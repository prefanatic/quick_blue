package com.example.quick_blue

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Regression coverage for the L2CAP connection lifecycle.
 *
 * A connection attempt that fails — or a socket closed before it ever connects —
 * must settle the pending `openL2cap` call instead of leaving the Dart future
 * pending forever, and the terminal callbacks (error/closed) must fire at most
 * once, with an explicit closure never surfacing as an error.
 */
class L2CapStreamDelegateTest {

    private class FakeL2CapSocket(
        private val connectFailure: IOException? = null,
        private val input: InputStream = ByteArrayInputStream(ByteArray(0)),
    ) : L2CapSocket {
        override fun connect() {
            connectFailure?.let { throw it }
        }

        override fun close() {}

        override val inputStream: InputStream get() = input
        override val outputStream: OutputStream get() = ByteArrayOutputStream()
    }

    @Test
    fun closeDrainsAcceptedWrites() = checkDrain(false)

    @Test
    fun closeReportsFailedQueuedWrite() = checkDrain(true)

    @Test
    fun stalledWriteAbortsAtCloseDeadline() = checkDrain(fail = false, stall = true)

    private fun checkDrain(fail: Boolean, stall: Boolean = false) {
        val opened = CountDownLatch(1)
        val writing = CountDownLatch(1)
        val release = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val terminal = CountDownLatch(1)
        val errors = mutableListOf<Exception>()
        val bytes = ByteArrayOutputStream()
        val socket = object : L2CapSocket {
            override fun connect() {}
            override fun close() = closed.countDown()
            override val inputStream = object : InputStream() {
                override fun read(): Int {
                    check(closed.await(5, TimeUnit.SECONDS))
                    return -1
                }
            }
            override val outputStream = object : OutputStream() {
                override fun write(value: Int) {
                    writing.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    if (fail && value == 2) throw IOException("write failed")
                    bytes.write(value)
                }
            }
        }
        val delegate = L2CapStreamDelegate(socket, { opened.countDown() }, { terminal.countDown() },
            {}, { errors.add(it) }, callbackDispatcher = Dispatchers.Unconfined)
        assertTrue(opened.await(5, TimeUnit.SECONDS))
        delegate.write(byteArrayOf(1))
        assertTrue(writing.await(5, TimeUnit.SECONDS))
        delegate.write(byteArrayOf(2))
        val drain = if (stall) delegate.close(drainTimeoutMillis = 25) else delegate.close()
        if (stall) {
            try {
                assertTrue("deadline must close the socket", closed.await(2, TimeUnit.SECONDS))
                assertTrue(terminal.await(2, TimeUnit.SECONDS))
                assertTrue(drain.isCancelled)
                assertTrue(errors.single().message.orEmpty().contains("timed out"))
            } finally {
                release.countDown()
            }
            return
        }
        release.countDown()
        assertTrue(terminal.await(5, TimeUnit.SECONDS))
        assertTrue(drain.isCompleted)
        assertEquals(fail, runBlocking { runCatching { drain.await() }.isFailure })
        assertEquals(if (fail) listOf("write failed") else emptyList(), errors.map { it.message })
        assertEquals(if (fail) listOf(1) else listOf(1, 2), bytes.toByteArray().map { it.toInt() })
    }

    @Test
    fun `a failing connect fails the pending open`() {
        val opened = CountDownLatch(1)
        val terminal = CountDownLatch(1)
        val openResults = mutableListOf<Result<Unit>>()
        val errors = mutableListOf<Exception>()
        var closedCount = 0

        L2CapStreamDelegate(
            socket = FakeL2CapSocket(connectFailure = IOException("PSM rejected")),
            onOpenSettled = {
                openResults += it
                opened.countDown()
            },
            closedCallback = {
                closedCount++
                terminal.countDown()
            },
            streamCallback = {},
            errorCallback = { errors += it },
            ioDispatcher = Dispatchers.Unconfined,
            callbackDispatcher = Dispatchers.Unconfined,
        )

        assertTrue("the pending open must settle", opened.await(5, TimeUnit.SECONDS))
        assertTrue("the socket must report closed", terminal.await(5, TimeUnit.SECONDS))
        assertEquals(1, openResults.size)
        assertTrue(
            "a failed connection must fail the open",
            openResults.single().isFailure,
        )
        assertEquals(1, errors.size)
        assertEquals(1, closedCount)
    }

    @Test
    fun `closing while connecting fails the open without a spurious error`() =
        assertCloseBeforeOpen(inFlight = true)

    @Test
    fun `closing before connect starts fails the open without a spurious error`() =
        assertCloseBeforeOpen(inFlight = false)

    private fun assertCloseBeforeOpen(inFlight: Boolean) {
        val entered = CountDownLatch(1)
        val released = CountDownLatch(1)
        lateinit var pending: Runnable
        val io = if (inFlight) Dispatchers.IO else Executor { pending = it }.asCoroutineDispatcher()
        val opened = CountDownLatch(1)
        val terminal = CountDownLatch(1)
        val openResults = mutableListOf<Result<Unit>>()
        val errors = mutableListOf<Exception>()
        var closedCount = 0

        val callbackExecutor = Executors.newSingleThreadExecutor()
        try {
            val socket = object : L2CapSocket {
                override fun connect() {
                    // Blocks until close() interrupts the connection attempt, exactly
                    // like BluetoothSocket.connect() when the socket is closed.
                    entered.countDown()
                    check(released.await(5, TimeUnit.SECONDS))
                    throw IOException("socket closed")
                }

                override fun close() {
                    released.countDown()
                }

                override val inputStream: InputStream
                    get() = ByteArrayInputStream(ByteArray(0))
                override val outputStream: OutputStream
                    get() = ByteArrayOutputStream()
            }

            val delegate = L2CapStreamDelegate(
                socket = socket,
                onOpenSettled = {
                    openResults += it
                    opened.countDown()
                },
                closedCallback = {
                    closedCount++
                    terminal.countDown()
                },
                streamCallback = {},
                errorCallback = { errors += it },
                ioDispatcher = io,
                callbackDispatcher = callbackExecutor.asCoroutineDispatcher(),
            )

            if (inFlight) assertTrue("connect must start", entered.await(5, TimeUnit.SECONDS))
            delegate.close()
            assertEquals("close must release the socket", 0L, released.count)
            if (!inFlight) {
                pending.run()
                assertEquals("connect must not start", 1L, entered.count)
            }

            assertTrue("the socket must report closed", terminal.await(5, TimeUnit.SECONDS))
            assertTrue("the pending open must settle", opened.await(5, TimeUnit.SECONDS))
            assertEquals(1, openResults.size)
            assertTrue(
                "a close during connect must fail the open",
                openResults.single().isFailure,
            )
            assertEquals(1, closedCount)
            assertTrue(
                "an explicit close must not surface as an error: $errors",
                errors.isEmpty(),
            )
        } finally {
            callbackExecutor.shutdownNow()
        }
    }

    @Test
    fun `a failure after the open reports error then closed exactly once`() {
        val opened = CountDownLatch(1)
        val terminal = CountDownLatch(1)
        val openResults = mutableListOf<Result<Unit>>()
        val errors = mutableListOf<Exception>()
        var closedCount = 0

        val socket = object : L2CapSocket {
            override fun connect() {}

            override fun close() {}

            override val inputStream: InputStream
                get() = object : InputStream() {
                    override fun read(): Int = throw IllegalStateException("read failed")
                }
            override val outputStream: OutputStream
                get() = ByteArrayOutputStream()
        }

        val delegate = L2CapStreamDelegate(
            socket = socket,
            onOpenSettled = {
                openResults += it
                opened.countDown()
            },
            closedCallback = {
                closedCount++
                terminal.countDown()
            },
            streamCallback = {},
            errorCallback = { errors += it },
            ioDispatcher = Dispatchers.Unconfined,
            callbackDispatcher = Dispatchers.Unconfined,
        )

        assertTrue("the open must settle", opened.await(5, TimeUnit.SECONDS))
        assertTrue("the socket must report closed", terminal.await(5, TimeUnit.SECONDS))
        assertTrue("a successful connect must open the socket", openResults.single().isSuccess)
        assertEquals(1, errors.size)
        assertEquals(1, closedCount)

        // A later close must not emit a second terminal event.
        delegate.close()
        assertEquals(1, errors.size)
        assertEquals(1, closedCount)
    }
}

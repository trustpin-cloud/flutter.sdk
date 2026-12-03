package cloud.trustpin.flutter.sdk.transport

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** The transport's own executor: reuse, the deadlock-free bound, expiry. */
internal class TransportExecutorTest {

    private val cap = 8
    private val executor = newTransportExecutor(2 * cap, keepAliveMillis = 200)

    @AfterTest
    fun tearDown() {
        executor.shutdownNow()
    }

    @Test
    fun sequentialTasksReuseIdleThreads() {
        val names = mutableSetOf<String>()
        repeat(100) {
            val done = CountDownLatch(1)
            executor.execute {
                synchronized(names) { names += Thread.currentThread().name }
                done.countDown()
            }
            assertTrue(done.await(5, TimeUnit.SECONDS))
            // Let the worker go back to waiting for work.
            Thread.sleep(2)
        }
        assertTrue(names.size <= 3, "100 sequential tasks used ${names.size} threads")
    }

    /**
     * Every request of the cap with one blocked write and one blocked read:
     * all 2 x cap tasks run at once. Tasks beyond that wait for a thread
     * instead of failing, and the pool never grows past its maximum.
     */
    @Test
    fun twiceTheCapOfBlockedTasksAllRun() {
        val release = CountDownLatch(1)
        val started = CountDownLatch(2 * cap)
        repeat(2 * cap) {
            executor.execute {
                started.countDown()
                release.await()
            }
        }
        assertTrue(started.await(5, TimeUnit.SECONDS), "every blocked task got a thread")

        val extra = CountDownLatch(4)
        repeat(4) { executor.execute { extra.countDown() } }
        assertEquals(4L, extra.count, "no thread beyond the maximum")
        release.countDown()
        assertTrue(extra.await(5, TimeUnit.SECONDS), "queued tasks run once threads free up")
        assertTrue(executor.largestPoolSize <= 2 * cap, "largest pool ${executor.largestPoolSize}")
    }

    @Test
    fun idleThreadsExpire() {
        val done = CountDownLatch(4)
        val release = CountDownLatch(1)
        repeat(4) {
            executor.execute {
                release.await()
                done.countDown()
            }
        }
        release.countDown()
        assertTrue(done.await(5, TimeUnit.SECONDS))
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (executor.poolSize > 0 && System.nanoTime() < deadline) Thread.sleep(20)
        assertEquals(0, executor.poolSize, "idle threads are retired")
    }

    /**
     * The caller that found every thread busy stalls past the keep-alive
     * before its task is queued, and every thread retires meanwhile: the
     * queued task still gets a thread.
     */
    @Test
    fun aTaskQueuedAfterEveryThreadRetiredStillRuns() {
        assertEquals(0, executor.poolSize)
        val ran = CountDownLatch(1)
        executor.rejectedExecutionHandler.rejectedExecution(Runnable { ran.countDown() }, executor)
        assertTrue(ran.await(5, TimeUnit.SECONDS), "the queued task got a thread")
    }

    @Test
    fun aStoppedExecutorRefusesWork() {
        executor.shutdownNow()
        var refused = false
        try {
            executor.execute {}
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            refused = true
        }
        assertTrue(refused)
    }
}
